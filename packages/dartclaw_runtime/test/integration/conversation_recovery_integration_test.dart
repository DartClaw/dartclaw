import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:dartclaw_core/dartclaw_core.dart' hide TurnRunner;
import 'package:dartclaw_kernel/dartclaw_kernel.dart';
import 'package:dartclaw_runtime/src/behavior/behavior_file_service.dart';
import 'package:dartclaw_runtime/src/conversation/admitted_exchanges.dart';
import 'package:dartclaw_runtime/src/conversation/conversation_clear.dart';
import 'package:dartclaw_runtime/src/conversation/turn_completion.dart';
import 'package:dartclaw_runtime/src/execution_coordinator.dart';
import 'package:dartclaw_runtime/src/governance/budget_exhausted_exception.dart';
import 'package:dartclaw_runtime/src/maintenance/session_maintenance_service.dart';
import 'package:dartclaw_runtime/src/mcp/conversation_lookup_tool.dart';
import 'package:dartclaw_runtime/src/mcp/mcp_server.dart' show McpCallerContext;
import 'package:dartclaw_runtime/src/mcp/task_tools.dart';
import 'package:dartclaw_runtime/src/observability/usage_tracker.dart';
import 'package:dartclaw_runtime/src/task/task_service.dart';
import 'package:dartclaw_runtime/src/turn_runner.dart';
import 'package:dartclaw_runtime/src/turn_wait_status.dart';
import 'package:logging/logging.dart';
import 'package:dartclaw_testing/dartclaw_testing.dart' show InMemoryFullTextIndex, InMemoryTaskRepository;
import 'package:test/test.dart';

import '../conversation/provider_continuity_fixture.dart';

void main() {
  _testRecovery();
  _testLookup();
  _testLifecycle();
  // 0.31 conversation recovery requirements, including unproven native inputs.
  test('uses only an attested compaction prefix', () async {
    final fixture = _Conversation();
    final wire = ContinuityClaudeWire(fixture.root);
    final events = <CompactionCompletedEvent>[];
    final eventSubscription = fixture.events.on<CompactionCompletedEvent>().listen(events.add);
    addTearDown(eventSubscription.cancel);
    final previousLevel = Logger.root.level;
    Logger.root.level = Level.ALL;
    final logs = <LogRecord>[];
    final logSubscription = Logger.root.onRecord.listen(logs.add);
    addTearDown(() async {
      await logSubscription.cancel();
      Logger.root.level = previousLevel;
    });

    final session = await fixture.sessions.createSession();
    await fixture.completedPair(session.id, 'Alex said Monday', 'Monday was a proposal');
    final runner = fixture.runner(wire.harness());
    for (final (index, trigger) in ['manual', 'auto'].indexed) {
      final result = await wire.drive(
        fixture.request(runner, session.id, 'request $trigger'),
        'answer $trigger',
        beforeReply: (process) async {
          final sent = process.capturedStdinJson.firstWhere((frame) => frame['type'] == 'control_request');
          final hooks = (sent['request'] as Map)['hooks'] as Map;
          expect(hooks['PostCompact'], [
            {
              'hookCallbackIds': ['hook_post_compact'],
              'timeout': 10,
            },
          ]);
          for (final event in ['PreCompact', 'PostCompact', 'malformed']) {
            final requestId = '$index-$event';
            process.emitStdout(
              jsonEncode({
                'type': 'control_request',
                'request_id': requestId,
                'request': {
                  'subtype': 'hook_callback',
                  'callback_id': event == 'PreCompact' ? 'hook_pre_compact' : 'hook_post_compact',
                  'input': event == 'malformed'
                      ? ['NATIVE-CALLBACK-SECRET']
                      : {
                          'hook_event_name': event,
                          'session_id': 'native-1',
                          'trigger': trigger,
                          'compact_summary': 'NATIVE-CALLBACK-SECRET',
                          'custom_instructions': 'UNTRUSTED-CALLBACK-FIELD',
                          'transcript_path': '/UNTRUSTED-CALLBACK-FIELD',
                        },
                },
              }),
            );
            final reply = await Stream<void>.periodic(const Duration(milliseconds: 4))
                .map(
                  (_) => process.capturedStdinJson.where(
                    (frame) => (frame['response'] as Map?)?['request_id'] == requestId,
                  ),
                )
                .firstWhere((frames) => frames.isNotEmpty)
                .timeout(const Duration(seconds: 3));
            final response = reply.single['response'] as Map;
            expect(response['subtype'], 'success');
            expect(response['response'], isNot(containsPair('decision', 'block')));
          }
          process.emitStdout(
            '{"type":"control_request","request":{"subtype":"hook_callback",'
            '"input":{"compact_summary":"NATIVE-CALLBACK-SECRET"}',
          );
          process.emitStdout(
            jsonEncode({
              'type': 'system',
              'subtype': 'compact_boundary',
              'compact_metadata': {
                'trigger': trigger,
                'pre_tokens': 3520 + index,
                'post_tokens': 394 + index,
                if (index == 1) 'preserved_messages': ['active-uuid'],
              },
            }),
          );
        },
      );
      expect(result.outcome.status, TurnStatus.completed);
    }
    final cold = await wire.drive(
      fixture.request(fixture.runner(wire.harness()), session.id, 'active request exactly once'),
      'recovered response',
    );
    expect(cold.outcome.status, TurnStatus.completed);
    expect(cold.text, contains('[user]: Alex said Monday'));
    expect(cold.text, contains('[assistant]: Monday was a proposal'));
    expect(cold.text, contains('[assistant]: answer auto'));
    expect('active request exactly once'.allMatches(cold.text), hasLength(1));
    expect(wire.requests, hasLength(3));
    expect(events.map((event) => [event.sessionId, event.trigger, event.preTokens, event.postTokens]), [
      [session.id, 'manual', 3520, 394],
      [session.id, 'auto', 3521, 395],
    ]);
    final output = [cold.text, ...logs.map((event) => '${event.message} ${event.error}')].join('\n');
    expect(output, isNot(contains('NATIVE-CALLBACK-SECRET')));
    expect(output, isNot(contains('UNTRUSTED-CALLBACK-FIELD')));
  });

  test('bounds recovery across restarts and refusal', () async {
    final fixture = _Conversation();
    final wire = ContinuityClaudeWire(fixture.root);
    final session = await fixture.sessions.createSession();
    await fixture.completedPair(session.id, 'Alex proposed Monday', 'Approval pending');
    await fixture.completedPair(session.id, 'Blair corrected to Thursday', 'Venue open');
    for (var index = 0; index < 18; index++) {
      await fixture.completedPair(session.id, 'request $index ${'x' * 3800}', 'answer $index ${'y' * 3900}');
    }
    await fixture.completedPair(session.id, 'long original ${'s' * 7000}', 'an eligible recent answer');
    final result = await wire.drive(
      fixture.request(fixture.runner(wire.harness()), session.id, 'follow-up exactly once'),
      'There is a gap',
    );
    expect(result.outcome.status, TurnStatus.completed);
    final history = result.text.substring(0, result.text.indexOf('</conversation_history>') + 23);
    expect(history.length, lessThanOrEqualTo(50000));
    expect(history, contains('excerpt shortened'));
    expect(history, contains('Recovery gap'));
    expect(result.text, endsWith('follow-up exactly once'));
    expect(wire.requests, hasLength(1));
  });
}

final class _RecordedUsage extends UsageTracker {
  new({required super.dataDir});

  final recorded = <UsageEvent>[];

  @override
  Future<void> record(
    UsageEvent event, {
    String? attemptId,
    TurnResult? result,
    bool estimated = false,
    bool reportsCost = true,
  }) async => recorded.add(event);
}

final class _Conversation {
  final Directory root;
  final events = EventBus();
  late final sessions = _PausingSessions(baseDir: root.path);
  late final messages = _ObservedMessages(baseDir: root.path, retentionForSession: sessions.retentionFor);
  late final usage = _RecordedUsage(dataDir: root.path);
  final requests = <ExecutionRequest>[];
  late void Function() expireRecovery;

  new({Directory? reopen}) : root = reopen ?? Directory.systemTemp.createTempSync('dartclaw_conversation_recovery_') {
    addTearDown(() async {
      await events.dispose();
      await messages.dispose();
      if (reopen == null) await root.delete(recursive: true);
    });
  }

  TurnRunner runner(
    AgentHarness harness, {
    ExecutionCoordinator? recovery,
    bool triggerDeadline = false,
    Object? Function(String?)? policy,
    TaskToolFilterGuard? filter,
    HistoryConfig historyConfig = const HistoryConfig.defaults(),
  }) {
    addTearDown(harness.dispose);
    return TurnRunner(
      harness: harness,
      messages: messages,
      sessions: sessions,
      eventBus: events,
      historyConfig: historyConfig,
      usageTracker: usage,
      providerPolicyScope: policy,
      taskToolFilterGuard: filter,
      recoveryExecutions: recovery == null ? null : () => recovery,
      turnMonitorTimerFactory: !triggerDeadline
          ? null
          : (delay, callback) {
              if (delay != const Duration(seconds: 15)) return Timer(delay, callback);
              final timer = Timer(const Duration(minutes: 1), callback);
              expireRecovery = () {
                timer.cancel();
                callback();
              };
              return timer;
            },
      behavior: BehaviorFileService(workspaceDir: root.path, personalMemoryEnabled: false),
      turnLimits: const TurnLimitsConfig.defaults(),
    );
  }

  ExecutionCoordinator allocator(
    ContinuityClaudeWire wire, {
    bool refuseBudget = false,
    Future<void> Function(List<String>)? beforeSpawn,
  }) {
    final gates = ExecutionCoordinator(
      providerCapacities: const {'claude': 1},
      admitExecution: (request) async {
        requests.add(request);
        if (refuseBudget) throw const BudgetExhaustedException(tokensUsed: 300, budget: 300);
      },
      releaseAdmission: (_) {},
      createWorker: (request) async {
        final filter = TaskToolFilterGuard(denyEmptyAllowlist: true)..allowedTools = request.allowedTools;
        return runner(
          wire.harness(
            allowedTools: request.allowedTools,
            environment: request.spawnEnvironment ?? const {},
            guards: GuardChain(guards: [filter]),
            beforeSpawn: beforeSpawn,
          ),
          filter: filter,
        );
      },
    );
    addTearDown(gates.dispose);
    return gates;
  }

  Future<void> fillHistory(String sessionId) async {
    for (var index = 0; index < 18; index++) {
      await completedPair(sessionId, 'request $index ${'x' * 3800}', 'answer $index ${'y' * 3900}');
    }
  }

  Future<Message> completedPair(String sessionId, String request, String answer, {String? sender}) async {
    final original = await messages.insertMessage(
      sessionId: sessionId,
      role: 'user',
      content: request,
      metadata: sender == null ? null : jsonEncode({'senderId': sender, 'senderDisplayName': sender}),
    );
    await TurnCompletion.persistSuccess(
      messages,
      sessionId: sessionId,
      requestId: original.id,
      turnId: 'original-${original.id}',
      answer: answer,
    );
    return original;
  }

  Future<TurnOutcome> request(
    TurnRunner runner,
    String sessionId,
    String text, {
    String? sender,
    String? directory,
    String agent = 'main',
  }) async {
    final original = await messages.insertMessage(
      sessionId: sessionId,
      role: 'user',
      content: text,
      metadata: sender == null ? null : jsonEncode({'senderId': sender, 'senderDisplayName': sender}),
    );
    final turn = await runner.reserveTurn(
      sessionId,
      directory: directory,
      agentName: agent,
      provenance: const TurnProvenance.web(),
      systemPromptOverride: 'Use only the admitted conversation.',
    );
    runner.executeTurn(sessionId, turn, [
      {...admittedUserEntry(original), admittedRequestIdKey: original.id},
    ], source: 'web');
    final outcome = await runner.waitForOutcome(sessionId, turn);
    await runner.waitForExecutionSettled(sessionId, turn);
    return outcome;
  }
}

final class _ObservedMessages extends MessageService {
  new({required super.baseDir, required super.retentionForSession});
  final preparing = <int>[];

  @override
  Future<({List<Message> head, List<Message> tail, bool complete})> getRecoveryOriginals(String sessionId) async {
    final result = await super.getRecoveryOriginals(sessionId);
    preparing.add(result.head.length + result.tail.length);
    return result;
  }
}

Map<String, dynamic> _summary(String earlier, String later) => {
  'statements': [
    {
      'kind': 'proposal',
      'text': 'Alex proposed Monday',
      'source_ids': [earlier],
    },
    {
      'kind': 'correction',
      'text': 'Blair corrected it to Thursday',
      'source_ids': [later],
    },
    {
      'kind': 'open_question',
      'text': 'Venue remains open',
      'source_ids': [later],
    },
    {
      'kind': 'goal',
      'text': 'Schedule the decision',
      'source_ids': [earlier, later],
    },
    {
      'kind': 'pending_action',
      'text': 'Check approvals',
      'source_ids': [later],
    },
    {
      'kind': 'verified_result',
      'text': 'Proposal recorded',
      'source_ids': [earlier],
    },
  ],
};

void _testRecovery() {
  group('bounds recovery across restarts and refusal', () {
    test('keeps the gap and recent pairs when an oversized summary cannot fit, including after reopen', () async {
      const historyConfig = HistoryConfig(maxTotalChars: 5000);
      const recentRequest = 'Keep the recent request';
      const recentAnswer = 'Keep the paired answer';
      final fixture = _Conversation();
      final wire = ContinuityClaudeWire(fixture.root);
      final session = await fixture.sessions.createSession();
      final earlier = await fixture.completedPair(session.id, 'Earlier request ${'x' * 3800}', 'Earlier answer');
      await fixture.completedPair(session.id, 'Filler request ${'y' * 1600}', 'Filler answer');
      await fixture.completedPair(session.id, recentRequest, recentAnswer);
      final oversized = {
        'statements': [
          {
            'kind': 'decision',
            'text': 'Oversized statement ${'z' * 6000}',
            'source_ids': [earlier.id],
          },
        ],
      };
      final runner = fixture.runner(
        wire.harness(historyConfig: historyConfig),
        recovery: fixture.allocator(wire),
        historyConfig: historyConfig,
      );
      const coldRequest = 'Interrupt this cold request';
      final cold = fixture.request(runner, session.id, coldRequest);
      await wire.replyNext('', structured: oversized);
      await wire.loseProcessDuringRequest();
      expect((await cold).status, TurnStatus.failed);
      expect(wire.requests, hasLength(2));
      final coldFrame = (wire.requests.last.frame['message'] as Map)['content'] as String;
      final saved = await fixture.sessions.readConversationArtifact(
        session.id,
        0,
        ConversationArtifact.conversationRecovery,
      );
      expect(saved?['summary'], oversized);

      final restarted = _Conversation(reopen: fixture.root);
      final reopenedWire = ContinuityClaudeWire(restarted.root);
      final reopenedRunner = restarted.runner(
        reopenedWire.harness(historyConfig: historyConfig),
        recovery: restarted.allocator(reopenedWire),
        historyConfig: historyConfig,
      );
      const reopenRequest = 'Continue after reopen';
      final reopened = await reopenedWire.drive(
        restarted.request(reopenedRunner, session.id, reopenRequest),
        'Continue from the recent answer',
      );
      expect(reopened.outcome.status, TurnStatus.completed);
      expect(restarted.requests, isEmpty);
      expect(reopenedWire.requests, hasLength(1));
      for (final (text, request) in [(coldFrame, coldRequest), (reopened.text, reopenRequest)]) {
        const close = '</conversation_history>';
        expect(text, contains(close));
        final history = text.substring(0, text.indexOf(close) + close.length);
        expect(history, contains('Recovery gap'));
        expect(history, contains('conversation_lookup'));
        expect(history, contains('[user]: $recentRequest\n[assistant]: $recentAnswer'));
        expect(history, isNot(contains('Oversized statement')));
        expect(history.length, lessThanOrEqualTo(historyConfig.maxTotalChars));
        expect(text, endsWith(request));
        expect(request.allMatches(text), hasLength(1));
      }
    });

    test('saves one sourced increment and does not repeat it after an interrupted foreground', () async {
      final fixture = _Conversation();
      final wire = ContinuityClaudeWire(fixture.root);
      final session = await fixture.sessions.createSession();
      final primary = fixture.runner(wire.harness());
      await wire.drive(
        fixture.request(primary, session.id, 'Alex proposed Monday', sender: 'Alex'),
        'Proposal',
        compact: true,
      );
      await wire.drive(
        fixture.request(primary, session.id, 'Blair corrected to Thursday', sender: 'Blair'),
        'Venue still open',
        compact: true,
      );
      await fixture.fillHistory(session.id);
      final originals = await fixture.messages.getMessages(session.id);
      final alex = originals.first;
      final blair = originals[2];
      final recovery = fixture.allocator(wire);
      final coldRunner = fixture.runner(wire.harness(), recovery: recovery);
      fixture.messages.preparing.clear();
      final interrupted = fixture.request(coldRunner, session.id, 'foreground will fail');
      final proof = await wire.replyNext(
        'unused provider prose',
        structured: _summary(alex.id, blair.id),
        inputTokens: 4011,
        outputTokens: 112,
        beforeReply: (process) async {
          for (final (name, expected) in [('Bash', 'deny'), ('StructuredOutput', 'allow')]) {
            Future<Map<Object?, Object?>> request(String method, Map<String, Object> input) async {
              final id = '$name-$method';
              process.emitStdout(
                jsonEncode({
                  'type': 'control_request',
                  'request_id': id,
                  'request': {'subtype': method, ...input},
                }),
              );
              final acknowledgements = await Stream<void>.periodic(const Duration(milliseconds: 4))
                  .map(
                    (_) => process.capturedStdinJson.where((frame) => (frame['response'] as Map?)?['request_id'] == id),
                  )
                  .firstWhere((frames) => frames.isNotEmpty)
                  .timeout(const Duration(seconds: 3));
              final response = acknowledgements.single['response'] as Map;
              return response['response'] as Map;
            }

            final hook =
                (await request('hook_callback', {
                      'input': {
                        'hook_event_name': 'PreToolUse',
                        'tool_name': name,
                        'tool_input': {'command': 'pwd'},
                      },
                    }))['hookSpecificOutput']
                    as Map;
            expect(hook['permissionDecision'], expected);
            final native = await request('can_use_tool', {'tool_use_id': name, 'tool_name': name});
            expect(native['behavior'], expected, reason: 'native permission requests on an empty work-tool grant');
          }
        },
      );
      final payload = jsonDecode(proof.text) as Map<String, dynamic>;
      final supplied = (payload['originals'] as List).cast<Map<String, dynamic>>();
      expect(supplied.map((item) => item['message_id']), containsAll([alex.id, blair.id]));
      expect(
        supplied.where((item) => item['role'] == 'user').map((item) => item['sender_id']),
        containsAll(['Alex', 'Blair']),
      );
      expect(supplied.length, inInclusiveRange(4, 16));
      expect(utf8.encode(proof.text).length, lessThanOrEqualTo(24 * 1024));
      expect(proof.text.contains('foreground will fail'), isFalse);
      await wire.loseProcessDuringRequest();
      expect((await interrupted).status, TurnStatus.failed);
      final checked = fixture.messages.preparing.toList();
      expect(checked, hasLength(4));
      expect(checked.every((sample) => sample <= originals.length + 1), isTrue);
      final stored = await fixture.sessions.readConversationArtifact(
        session.id,
        0,
        ConversationArtifact.conversationRecovery,
      );
      expect(stored?['covered'], isA<int>().having((count) => count, 'covered pairs', greaterThanOrEqualTo(2)));
      expect(fixture.requests.single.allowedTools, isEmpty);
      expect(fixture.requests.single.admission, ExecutionAdmission.failFast);
      expect(fixture.requests.single.spawnEnvironment, containsPair('CLAUDE_CODE_MAX_OUTPUT_TOKENS', '1536'));
      expect(wire.arguments.where((args) => args.contains('--json-schema')), hasLength(1));
      expect(
        fixture.usage.recorded,
        contains(
          isA<UsageEvent>()
              .having((event) => event.agentName, 'agentName', 'conversation-recovery')
              .having((event) => event.inputTokens, 'inputTokens', 4011)
              .having((event) => event.outputTokens, 'outputTokens', 112),
        ),
      );

      final restarted = _Conversation(reopen: fixture.root);
      final nextWire = ContinuityClaudeWire(restarted.root);
      final nextAllocator = restarted.allocator(nextWire);
      final nextRunner = restarted.runner(nextWire.harness(), recovery: nextAllocator);
      final reused = await nextWire.drive(
        restarted.request(nextRunner, session.id, 'recover after restart'),
        'Now Thursday',
      );
      expect(reused.outcome.status, TurnStatus.completed);
      expect(reused.text.contains('Alex proposed Monday'), isTrue);
      expect(reused.text.contains('Blair corrected it to Thursday'), isTrue);
      expect(reused.text.contains('Venue remains open'), isTrue);
      expect(reused.text.contains('Recovery gap'), isTrue);
      expect(reused.text.contains('unused provider prose'), isFalse);
      expect('recover after restart'.allMatches(reused.text), hasLength(1));
      expect(nextWire.requests, hasLength(1));

      restarted.messages.preparing.clear();
      final warm = await nextWire.drive(restarted.request(nextRunner, session.id, 'warm question'), 'warm answer');
      expect(warm.text, 'warm question');
      expect(nextWire.requests, hasLength(2));
      expect(restarted.messages.preparing, hasLength(1));
      expect(restarted.requests, isEmpty);
      final transcript = await restarted.messages.getMessages(session.id);
      expect(transcript.any((message) => message.content.contains('Venue remains open')), isFalse);
      print('Storage samples: cold ${checked.join(", ")}, warm ${restarted.messages.preparing.single} originals');
      final extending = restarted.request(
        restarted.runner(nextWire.harness(), recovery: nextAllocator),
        session.id,
        'continue after a second restart',
      );
      final nextProof = await nextWire.replyNext('', structured: _summary(alex.id, blair.id));
      final nextPayload = jsonDecode(nextProof.text) as Map<String, dynamic>;
      expect(nextPayload['previous_summary'], _summary(alex.id, blair.id));
      expect(
        (nextPayload['originals'] as List).map((source) => (source as Map)['message_id']),
        isNot(contains(alex.id)),
      );
      final extended = await nextWire.drive(extending, 'confirmed recovery');
      expect(extended.outcome.status, TurnStatus.completed);
      expect(extended.text.contains('Blair corrected it to Thursday'), isTrue);
      expect(nextWire.requests, hasLength(4));
    });

    for (final refusal in ['capacity', 'budget', 'invalid', 'timeout', 'cancelled']) {
      test('degrades once on $refusal', () async {
        final fixture = _Conversation();
        final wire = ContinuityClaudeWire(fixture.root);
        final session = await fixture.sessions.createSession();
        await fixture.fillHistory(session.id);
        final allocate = fixture.allocator(wire, refuseBudget: refusal == 'budget');
        final held = refusal != 'capacity'
            ? null
            : await allocate.acquire(
                const ExecutionRequest(
                  surface: ExecutionSurface.logicalAgent,
                  providerId: 'claude',
                  policy: ExecutionPolicy.host(),
                  sessionId: 'held-capacity',
                ),
              );
        if (held != null) addTearDown(held.release);
        final runner = fixture.runner(wire.harness(), recovery: allocate, triggerDeadline: refusal == 'timeout');
        final pending = fixture.request(runner, session.id, 'outstanding request');
        if (refusal == 'timeout' || refusal == 'cancelled') {
          await wire.waitForNextRequest();
          wire.drove++;
          if (refusal == 'cancelled') {
            final turnId = runner.turnStatus(session.id).turnId!;
            await runner.cancelTurnById(
              session.id,
              turnId,
              TurnCancelReason.automationCancel,
              enforceCanCancel: false,
              restartWorker: false,
            );
            expect((await pending).status, TurnStatus.cancelled);
            expect(wire.requests, hasLength(1));
            expect(
              (await fixture.sessions.readConversationArtifact(
                session.id,
                0,
                ConversationArtifact.conversationRecovery,
              ))?['summary'],
              isNull,
            );
            return;
          }
          fixture.expireRecovery();
        } else if (refusal == 'invalid') {
          await wire.replyNext('', structured: _summary('forged', 'not supplied'));
        }
        final result = await wire.drive(pending, 'Use the available originals');
        expect(result.outcome.status, TurnStatus.completed);
        expect(result.text.contains('Recovery gap'), isTrue);
        expect(result.text.contains('($refusal)'), isTrue);
        expect(result.text.contains('forged'), isFalse);
        expect('outstanding request'.allMatches(result.text), hasLength(1));
        expect(wire.requests, hasLength(refusal == 'timeout' || refusal == 'invalid' ? 2 : 1));
        expect(
          (await fixture.sessions.readConversationArtifact(
            session.id,
            0,
            ConversationArtifact.conversationRecovery,
          ))?['summary'],
          isNull,
        );
      });
    }

    test('a byte-bounded read retains the recent end without advancing over the unread middle', () async {
      final fixture = _Conversation();
      final wire = ContinuityClaudeWire(fixture.root);
      final session = await fixture.sessions.createSession();
      final source = await fixture.completedPair(session.id, 'eligible start', 'first answer');
      await fixture.completedPair(session.id, 'unread middle ${'m' * (1100 * 1024)}', 'too far from its request');
      await fixture.completedPair(session.id, 'recent original', 'recent answer');
      final runner = fixture.runner(wire.harness(), recovery: fixture.allocator(wire));
      final pending = fixture.request(runner, session.id, 'current original');
      final synthesis = await wire.replyNext('', structured: _summary(source.id, source.id), inputTokens: 200);
      expect(synthesis.text.contains('eligible start'), isTrue);
      expect(synthesis.text.contains('unread middle'), isFalse);
      expect(synthesis.text.contains('too far from its request'), isFalse);
      final result = await wire.drive(pending, 'used the safe history', inputTokens: 100);
      expect(result.text.contains('[assistant]: recent answer'), isTrue);
      expect(result.text.contains('unread middle'), isFalse);
      expect(result.text.contains('too far from its request'), isFalse);
      expect(result.text.contains('Recovery gap'), isTrue);
      expect(result.text.endsWith('current original'), isTrue);
      expect(
        (await fixture.sessions.readConversationArtifact(
          session.id,
          0,
          ConversationArtifact.conversationRecovery,
        ))?['covered'],
        1,
      );
      expect(fixture.messages.preparing.every((records) => records <= 6), isTrue);

      final sibling = await fixture.sessions.createSession();
      final other = await wire.drive(
        fixture.request(runner, sibling.id, 'other chat'),
        'private answer',
        inputTokens: 17,
      );
      expect(other.text, 'other chat');
      final back = await wire.drive(
        fixture.request(runner, session.id, 'return to first'),
        'continued',
        inputTokens: 21,
      );
      expect(back.text, contains('Blair corrected it to Thursday'));
      expect(back.text, contains('Recovery gap'));
      expect(back.text, contains('[assistant]: used the safe history'));
      expect(back.text, isNot(contains('private answer')));
      expect('return to first'.allMatches(back.text), hasLength(1));
      final warm = await wire.drive(fixture.request(runner, session.id, 'warm follow-up'), 'done', inputTokens: 12);
      expect(warm.text, 'warm follow-up');
      expect(fixture.requests, hasLength(1));
      expect(wire.requests, hasLength(5));
      await fixture.usage.drain();
      final records = fixture.usage.recorded;
      expect(records.where((event) => event.agentName == 'conversation-recovery').single.inputTokens, 200);
      expect(
        records
            .where((event) => event.sessionId == session.id && event.agentName == 'main')
            .map((event) => event.inputTokens),
        [100, 21, 12],
      );
      expect(records.where((event) => event.sessionId == sibling.id).single.inputTokens, 17);
    });

    test('a moving byte window keeps live context until a clipped original changes', () async {
      final fixture = _Conversation();
      final wire = ContinuityClaudeWire(fixture.root);
      final session = await fixture.sessions.createSession();
      await fixture.completedPair(session.id, 'eligible start', 'first answer');
      await fixture.completedPair(session.id, 'unread middle ${'m' * (1100 * 1024)}', 'unread answer');
      await fixture.completedPair(session.id, 'sliding edge', 'older answer');
      await fixture.completedPair(session.id, 'x' * 490000, 'answer');
      final runner = fixture.runner(wire.harness());
      final initial = await wire.drive(fixture.request(runner, session.id, 'first active request'), 'first reply');
      expect(initial.text, endsWith('first active request'));
      final original = (await fixture.messages.getMessages(session.id))
          .singleWhere((message) => message.content == 'first active request');

      for (final (size, letter) in [(38000, 'q'), (490000, 'r')]) {
        final active = letter * size;
        final warm = await wire.drive(fixture.request(runner, session.id, active), 'warm reply');
        expect(warm.outcome.status, TurnStatus.completed);
        expect(warm.text.length, size, reason: 'The current request must be the entire warm frame');
        expect(warm.text == active, isTrue);
      }
      expect(wire.processes, hasLength(1));
      expect(fixture.messages.preparing.every((records) => records <= 9), isTrue);

      final clipped = await fixture.messages.getRecoveryOriginals(session.id);
      expect([...clipped.head, ...clipped.tail].any((message) => message.id == original.id), isFalse);
      await fixture.messages.replaceMessageWithIdentity(
        sessionId: session.id,
        messageId: original.id,
        content: 'changed clipped original',
      );
      final changed = await wire.drive(fixture.request(runner, session.id, 'after the edit'), 'new context');
      expect(changed.outcome.status, TurnStatus.completed);
      expect(changed.text, contains('Recovery gap'));
      expect(changed.text, endsWith('after the edit'));
      expect(wire.processes, hasLength(2));
    });
  });
}

void _testLookup() {
  test('reopens originals and checks work before acting', () async {
    final fixture = _Conversation();
    final own = await fixture.sessions.createSession();
    final sibling = await fixture.sessions.createSession();
    final archived = await fixture.sessions.createSession();
    for (var i = 0; i < 512; i++) {
      await fixture.messages.insertMessage(sessionId: own.id, role: 'system', content: 'Internal event');
    }
    final oldStatus = await fixture.completedPair(
      own.id,
      'Last week the task was marked finished',
      'Historical status',
    );
    const text = 'Öresund-4424 Thursday decision. Constraint: "wait for the Wednesday handoff".';
    final source = await fixture.completedPair(own.id, '${'p' * 4300} $text', 'Approved last week', sender: 'Blair');
    final foreign = await fixture.completedPair(sibling.id, text, 'Other conversation');
    final former = await fixture.completedPair(archived.id, text, 'Archive conversation');
    await fixture.sessions.updateSessionType(archived.id, SessionType.archive);
    final blocked = await fixture.messages.insertMessage(sessionId: own.id, role: 'user', content: text);
    await fixture.messages.insertMessage(
      sessionId: own.id,
      role: 'assistant',
      content: 'blocked',
      metadata: TurnCompletion.encode(blocked.id, 'blocked', TurnStatus.failed),
    );
    await fixture.fillHistory(own.id);
    var indexUnavailable = false;
    final index = InMemoryFullTextIndex(
      beforeSearch: () async {
        if (indexUnavailable) throw StateError('storage unavailable');
      },
    );
    await ConversationIndexProjection(sessions: fixture.sessions, messages: fixture.messages).rebuild(index);
    final lookup = ConversationLookupTool(
      sessions: fixture.sessions,
      messages: fixture.messages,
      search: ConversationSearchService(index: index),
      currentChannelRow: (_) => null,
    );
    final caller = McpCallerContext(
      authorityId: 'owner',
      sourceEvent: 'conversation',
      sessionId: own.id,
      deployment: true,
      turn: const TurnProvenance.web(),
    );
    Future<Map<Object?, Object?>> open(Map<String, dynamic> args) async =>
        jsonDecode((await lookup.callWithContext(args, caller) as ToolResultText).content) as Map;
    final repository = InMemoryTaskRepository();
    final tasks = TaskService(repository);
    addTearDown(tasks.dispose);
    final task = await tasks.create(
      id: 'work-for-review',
      title: 'Deploy Öresund',
      description: 'Await approval',
      autoStart: false,
    );
    await repository.update(task.copyWith(status: TaskStatus.review));
    final statusTool = TaskListTool(tasks: tasks);
    final wire = ContinuityClaudeWire(fixture.root);
    final denied = fixture.allocator(wire, refuseBudget: true);
    final result = await wire.drive(
      fixture.request(
        fixture.runner(wire.harness(), recovery: denied),
        own.id,
        'Check the exact decision before acting',
      ),
      'Approval is still pending',
      beforeReply: (_) async {
        for (final degraded in [false, true]) {
          indexUnavailable = degraded;
          final hits = await open({'query': 'Öresund-4424'});
          expect(hits['status'], degraded ? 'index_unavailable' : 'ok');
          final hit = (hits['sources'] as List).single as Map;
          expect(hit['message_id'], source.id);
          expect(hit['sender_id'], 'Blair');
          expect(hit['text'], contains('Öresund-4424 Thursday decision'));
          final exact = await open({'message_id': source.id, 'offset': hit['offset']});
          expect((exact['sources'] as List).single, containsPair('sender_display_name', 'Blair'));
          expect(((exact['sources'] as List).single as Map)['text'], contains('"wait for the Wednesday handoff"'));
          for (final other in [foreign, former, blocked]) {
            expect(await open({'message_id': other.id}), {'status': 'unavailable', 'sources': []});
          }
          final live = await statusTool.callWithContext({'status': 'review'}, caller) as ToolResultText;
          expect(
            ((jsonDecode(live.content) as Map)['tasks'] as List).single,
            allOf(containsPair('task_id', task.id), containsPair('status', 'review')),
          );
        }
      },
    );
    expect(result.outcome.status, TurnStatus.completed);
    expect(result.text.contains('Recovery gap'), isTrue);
    expect(result.text.contains('conversation_lookup'), isTrue);
    expect(result.text.contains('task_list before acting'), isTrue);
    expect(result.text.contains('Öresund-4424'), isFalse);
    expect(fixture.requests, hasLength(1));
    expect(wire.requests, hasLength(1));
    final recovered = fixture.request(
      fixture.runner(wire.harness(), recovery: fixture.allocator(wire), policy: (_) => 'current policy'),
      own.id,
      'Check whether the task can proceed',
    );
    final recoveryInput = await wire.replyNext(
      '',
      structured: {
        'statements': [
          {
            'kind': 'verified_result',
            'text': 'Last week the task was marked finished',
            'source_ids': [oldStatus.id],
          },
        ],
      },
    );
    expect(recoveryInput.text, contains(oldStatus.id));
    final after = await wire.drive(
      recovered,
      'Await approval',
      beforeReply: (_) async {
        final live = await statusTool.callWithContext({'status': 'review'}, caller) as ToolResultText;
        expect(((jsonDecode(live.content) as Map)['tasks'] as List).single, containsPair('status', 'review'));
      },
    );
    expect(after.text, contains('Recovered prefix'));
    expect(after.text, contains('Last week the task was marked finished'));
    expect(after.text, contains('task_list before acting'));
    expect(wire.requests, hasLength(3));
    expect((await tasks.list()).single.status, TaskStatus.review);
  });
}

final class _PausingSessions extends SessionService {
  new({required super.baseDir});
  Future<void> Function()? beforeSummaryCommit;
  Future<void> Function()? afterFinalStateRead;
  bool recoveryReadFails = false;
  bool recoveryWriteFails = false;
  bool summaryCommitted = false;

  @override
  Future<ConversationState> getConversationState(String id, {bool withRecords = true}) async {
    final state = await super.getConversationState(id, withRecords: withRecords);
    if (summaryCommitted) {
      final change = afterFinalStateRead;
      afterFinalStateRead = null;
      await change?.call();
    }
    return state;
  }

  @override
  Future<Map<String, dynamic>?> readConversationArtifact(String id, int lifetime, ConversationArtifact kind) {
    if (recoveryReadFails) throw const FileSystemException('private-store-marker');
    return super.readConversationArtifact(id, lifetime, kind);
  }

  @override
  Future<bool> writeConversationArtifact(
    String id,
    int lifetime,
    ConversationArtifact kind, {
    required String? generation,
    required Map<String, dynamic> next,
    required bool Function() stillAllowed,
    bool archived = false,
  }) async {
    if (recoveryWriteFails) throw const FileSystemException('private-store-marker');
    final summary = next['summary'] != null;
    if (summary) await beforeSummaryCommit?.call();
    final result = await super.writeConversationArtifact(
      id,
      lifetime,
      kind,
      generation: generation,
      next: next,
      stillAllowed: stillAllowed,
      archived: archived,
    );
    if (summary && result) summaryCommitted = true;
    return result;
  }
}

void _testLifecycle() {
  group('fences recovery state through lifecycle changes', () {
    for (final (synthesis, replaceOriginal) in [(false, false), (true, false), (false, true), (true, true)]) {
      test(
        '${replaceOriginal ? 'Original replacement' : 'revocation'} during ${synthesis ? 'synthesis' : 'foreground'} startup withholds recovery input',
        () async {
          final fixture = _Conversation();
          final wire = ContinuityClaudeWire(fixture.root);
          final target = await fixture.sessions.createSession();
          final evidence = await fixture.completedPair(target.id, 'first original', 'first answer');
          await fixture.fillHistory(target.id);
          final recent = (await fixture.messages.getMessages(target.id)).lastWhere((message) => message.role == 'user');
          var policy = 'initial';
          var changed = false;
          Future<void> changeAuthority(List<String> args) async {
            if (synthesis && !args.contains('--json-schema')) return;
            if (replaceOriginal) {
              await fixture.messages.replaceMessageWithIdentity(
                sessionId: target.id,
                messageId: recent.id,
                content: 'corrected during startup',
              );
            } else {
              policy = 'narrowed';
            }
            changed = true;
          }

          final coordinator = fixture.allocator(wire, beforeSpawn: synthesis ? changeAuthority : null);
          final runner = fixture.runner(
            wire.harness(beforeSpawn: synthesis ? null : changeAuthority),
            recovery: coordinator,
            policy: (_) => policy,
          );
          final pending = fixture.request(runner, target.id, 'request with revocation');
          if (!synthesis) await wire.replyNext('', structured: _summary(evidence.id, evidence.id));
          final outcome = await Future.any([pending, wire.waitForNextRequest().then<TurnOutcome?>((_) => null)]);
          if (outcome == null) await wire.loseProcessDuringRequest();
          expect(changed, isTrue);
          expect(wire.requests.length, synthesis ? 0 : 1);
          expect(outcome?.status, TurnStatus.failed);
        },
      );
    }

    test('cancellation during schema worker startup sends no provider input', () async {
      final fixture = _Conversation();
      final wire = ContinuityClaudeWire(fixture.root);
      final target = await fixture.sessions.createSession();
      await fixture.fillHistory(target.id);
      final starting = Completer<void>();
      final release = Completer<void>();
      addTearDown(() {
        if (!release.isCompleted) release.complete();
      });
      final allocator = fixture.allocator(
        wire,
        beforeSpawn: (arguments) async {
          if (!arguments.contains('--json-schema')) return;
          starting.complete();
          await release.future;
        },
      );
      final runner = fixture.runner(wire.harness(), recovery: allocator);
      final pending = fixture.request(runner, target.id, 'request cancelled during startup');
      await starting.future.timeout(const Duration(seconds: 3));
      await runner.cancelTurnById(
        target.id,
        runner.turnStatus(target.id).turnId!,
        TurnCancelReason.automationCancel,
        enforceCanCancel: false,
        restartWorker: false,
      );
      release.complete();
      expect((await pending).status, TurnStatus.cancelled);
      await allocator.dispose();
      expect(wire.requests, isEmpty);
      expect(
        (await fixture.sessions.readConversationArtifact(
          target.id,
          0,
          ConversationArtifact.conversationRecovery,
        ))?['summary'],
        isNull,
      );
    });

    for (final writing in [false, true]) {
      test('keeps recent exchanges after a recovery ${writing ? 'write' : 'read'} error', () async {
        final fixture = _Conversation();
        final wire = ContinuityClaudeWire(fixture.root);
        final target = await fixture.sessions.createSession();
        await fixture.fillHistory(target.id);
        fixture.sessions.recoveryReadFails = !writing;
        fixture.sessions.recoveryWriteFails = writing;
        final runner = fixture.runner(wire.harness(), recovery: fixture.allocator(wire));
        final response = await wire.drive(
          fixture.request(runner, target.id, 'current request'),
          'using recent context',
        );
        expect(response.outcome.status, TurnStatus.completed);
        expect(response.text, contains('[assistant]: answer 17'));
        expect(response.text, contains('Recovery gap'));
        expect(response.text, isNot(contains('private-store-marker')));
        expect(response.text, endsWith('current request'));
        expect(wire.requests, hasLength(1));
      });
    }

    test('drops a replaced summary after the final lifecycle read', () async {
      final fixture = _Conversation();
      final wire = ContinuityClaudeWire(fixture.root);
      final target = await fixture.sessions.createSession();
      final evidence = await fixture.completedPair(target.id, 'first original', 'first answer');
      await fixture.fillHistory(target.id);
      var replaced = false;
      fixture.sessions.afterFinalStateRead = () async {
        final state = (await fixture.sessions.readConversationArtifact(
          target.id,
          0,
          ConversationArtifact.conversationRecovery,
        ))!;
        replaced = await fixture.sessions.writeConversationArtifact(
          target.id,
          0,
          ConversationArtifact.conversationRecovery,
          generation: state['generation'] as String,
          next: {'generation': 'replacement', 'scope': state['scope']},
          stillAllowed: () => true,
        );
      };
      final runner = fixture.runner(wire.harness(), recovery: fixture.allocator(wire));
      final pending = fixture.request(runner, target.id, 'request after replacement');
      await wire.replyNext('', structured: _summary(evidence.id, evidence.id));
      final result = await wire.drive(pending, 'Use recent history only');
      expect(replaced, isTrue);
      expect(result.text, isNot(contains('Recovered prefix')));
      expect(result.text, contains('[assistant]: answer 17'));
      expect(result.text, contains('Recovery gap'));
      expect(wire.requests, hasLength(2));
    });

    for (final change in ['newer', 'clear', 'archive', 'delete', 'grant', 'cancel']) {
      test('drops an unsettled summary after $change', () async {
        final fixture = _Conversation();
        final wire = ContinuityClaudeWire(fixture.root);
        final target = await fixture.sessions.createSession();
        final sibling = await fixture.sessions.createSession();
        final evidence = await fixture.completedPair(target.id, 'first original', 'first answer');
        final isolated = await fixture.completedPair(sibling.id, 'unrelated original', 'unrelated answer');
        await fixture.fillHistory(target.id);
        final arrived = Completer<void>();
        final release = Completer<void>();
        addTearDown(() {
          if (!release.isCompleted) release.complete();
        });
        fixture.sessions.beforeSummaryCommit = () async {
          arrived.complete();
          await release.future;
        };
        var policy = 'initial';
        final runner = fixture.runner(wire.harness(), recovery: fixture.allocator(wire), policy: (_) => policy);
        final pending = fixture.request(runner, target.id, 'interrupted request');
        await wire.replyNext('', structured: _summary(evidence.id, evidence.id));
        await arrived.future.timeout(const Duration(seconds: 3));
        final claimed = (await fixture.sessions.readConversationArtifact(
          target.id,
          0,
          ConversationArtifact.conversationRecovery,
        ))!;
        expect(claimed['summary'], isNull);
        switch (change) {
          case 'newer':
            expect(
              await fixture.sessions.writeConversationArtifact(
                target.id,
                0,
                ConversationArtifact.conversationRecovery,
                generation: claimed['generation'] as String,
                next: {...claimed, 'generation': 'newer-attempt'},
                stillAllowed: () => true,
              ),
              isTrue,
            );
          case 'clear':
            await clearConversation(
              sessions: fixture.sessions,
              messages: fixture.messages,
              sessionId: target.id,
              now: DateTime.now(),
            );
          case 'archive':
            await fixture.sessions.updateSessionType(target.id, SessionType.archive);
          case 'delete':
            await fixture.sessions.deleteSession(target.id);
          case 'grant':
            policy = 'narrower';
          case 'cancel':
            await runner.cancelTurnById(
              target.id,
              runner.turnStatus(target.id).turnId!,
              TurnCancelReason.automationCancel,
              enforceCanCancel: false,
              restartWorker: false,
            );
        }
        release.complete();

        if (change == 'newer') {
          final result = await wire.drive(pending, 'Use recent history only');
          expect(result.text.contains('Alex proposed Monday'), isFalse);
        } else {
          expect((await pending).status, change == 'cancel' ? TurnStatus.cancelled : TurnStatus.failed);
        }
        final state = await fixture.sessions.readConversationArtifact(
          target.id,
          0,
          ConversationArtifact.conversationRecovery,
        );
        expect(state?['summary'], isNull);
        if (change == 'newer') expect(state?['generation'], 'newer-attempt');
        expect(wire.requests, hasLength(change == 'newer' ? 2 : 1));
        expect(
          await fixture.sessions.readConversationArtifact(sibling.id, 0, ConversationArtifact.conversationRecovery),
          isNull,
        );
        expect((await fixture.messages.getMessage(sibling.id, isolated.id))?.content, 'unrelated original');
        if (change == 'clear' || change == 'delete') {
          expect(
            await fixture.sessions.readConversationArtifact(target.id, 1, ConversationArtifact.conversationRecovery),
            isNull,
          );
        } else {
          expect((await fixture.messages.getMessage(target.id, evidence.id))?.content, evidence.content);
        }
      });
    }

    for (final disposition in ['successful', 'refused', 'failed', 'cancelled']) {
      test('archives originals and drops $disposition recovery state before an offline deletion', () async {
        final fixture = _Conversation();
        final wire = ContinuityClaudeWire(fixture.root);
        final target = await fixture.sessions.createSession();
        final source = await fixture.completedPair(
          target.id,
          'retention-original-marker',
          'keep the original',
          sender: 'Blair',
        );
        await fixture.fillHistory(target.id);
        final runner = fixture.runner(
          wire.harness(),
          recovery: fixture.allocator(wire, refuseBudget: disposition == 'refused'),
        );
        final pending = fixture.request(runner, target.id, 'answer before maintenance');
        switch (disposition) {
          case 'successful':
            await wire.replyNext('', structured: _summary(source.id, source.id));
          case 'failed':
            await wire.loseProcessDuringRequest();
          case 'cancelled':
            await wire.waitForNextRequest();
            wire.drove++;
            await runner.cancelTurnById(
              target.id,
              runner.turnStatus(target.id).turnId!,
              TurnCancelReason.automationCancel,
              enforceCanCancel: false,
              restartWorker: false,
            );
        }
        if (disposition == 'cancelled') {
          expect((await pending).status, TurnStatus.cancelled);
        } else {
          final result = await wire.drive(pending, 'visible response');
          expect(result.text.contains('Recovered prefix'), disposition == 'successful');
        }
        final restored = _Conversation(reopen: fixture.root);
        final beforeArchive = await restored.sessions.readConversationArtifact(
          target.id,
          0,
          ConversationArtifact.conversationRecovery,
        );
        expect(beforeArchive?['attempt'], isA<String>());
        expect(beforeArchive?['summary'] != null, disposition == 'successful');
        if (disposition == 'successful') {
          final otherWorkspace = await fixture.root.createTemp('other-execution-directory-');
          final changed = await wire.drive(
            restored.request(
              restored.runner(wire.harness()),
              target.id,
              'Use another agent in another directory',
              directory: otherWorkspace.path,
              agent: 'different-agent',
            ),
            'Continued with eligible recent originals',
          );
          expect(changed.outcome.status, TurnStatus.completed);
          expect(changed.text, isNot(contains('Recovered prefix')));
          expect(changed.text, contains('Recovery gap'));
          expect(wire.directories.last, otherWorkspace.path);
        }
        final current = await restored.sessions.createSession();
        final retention = SessionMaintenanceService(
          sessions: restored.sessions,
          config: const SessionMaintenanceConfig(pruneAfterDays: 0, maxSessions: 1),
          activeChannelKeys: const {},
          activeJobIds: const {},
        );
        final preview = await retention.run();
        expect(preview.sessionsArchived, 0);
        expect(preview.actions.single.sessionId, target.id);
        final applied = await retention.run(modeOverride: MaintenanceMode.enforce);
        expect(applied.sessionsArchived, 1);
        expect(
          await restored.sessions.readConversationArtifact(target.id, 0, ConversationArtifact.conversationRecovery),
          isNull,
        );
        final original = await restored.messages.getMessage(target.id, source.id);
        expect(original?.content, source.content);
        expect(original?.createdAt, source.createdAt);
        expect(originalMetadata(original!)?['senderId'], 'Blair');
        final index = InMemoryFullTextIndex();
        final projection = ConversationIndexProjection(sessions: restored.sessions, messages: restored.messages);
        await projection.rebuild(index);
        expect(
          (await index.search('retention-original-marker', userId: 'owner')).map((hit) => hit.id),
          contains(ConversationIndexProjection.documentId(target.id, source.id, lifetime: 0)),
        );
        expect((await index.search('Venue remains open', userId: 'owner')), isEmpty);
        final offline = _Conversation(reopen: restored.root);
        await offline.messages.insertMessage(sessionId: current.id, role: 'user', content: 'z' * (1024 * 1024));
        final cleanup = SessionMaintenanceService(
          sessions: offline.sessions,
          config: const SessionMaintenanceConfig(pruneAfterDays: 0, maxSessions: 0),
          activeChannelKeys: const {},
          activeJobIds: const {},
        );
        expect((await cleanup.run()).actions, isEmpty);
        expect((await cleanup.run(modeOverride: MaintenanceMode.enforce)).sessionsDeleted, 0);
        await offline.sessions.deleteSession(target.id);
        await projection.rebuild(index);
        expect(await index.search('retention-original-marker', userId: 'owner'), isEmpty);
        expect(
          await restored.sessions.readConversationArtifact(target.id, 0, ConversationArtifact.conversationRecovery),
          isNull,
        );
        expect(
          wire.requests,
          hasLength(switch (disposition) {
            'successful' => 3,
            'failed' => 2,
            _ => 1,
          }),
        );
      });
    }

    test('temporary conversations create no recovery file or worker', () async {
      final fixture = _Conversation();
      final wire = ContinuityClaudeWire(fixture.root);
      final target = await fixture.sessions.createSession(retention: ConversationRetention.process);
      await fixture.fillHistory(target.id);
      final runner = fixture.runner(wire.harness(), recovery: fixture.allocator(wire));
      final result = await wire.drive(fixture.request(runner, target.id, 'keep this temporary'), 'temporary result');
      expect(result.outcome.status, TurnStatus.completed);
      expect(result.text.contains('Recovery gap'), isTrue);
      expect(
        await fixture.sessions.readConversationArtifact(target.id, 0, ConversationArtifact.conversationRecovery),
        isNull,
      );
      expect(await Directory('${fixture.root.path}/${target.id}').exists(), isFalse);
      expect(fixture.requests, isEmpty);
      expect(wire.requests, hasLength(1));
    });
  });
}
